import Foundation
import Combine
import CryptoKit
import CoreServices

struct QuotaRelease: Equatable, Codable {
    struct Installer: Equatable, Codable {
        let download: URL
        let checksum: URL
    }

    let tag: String
    let summary: String
    let architecture: String
    let page: URL
    let installer: Installer?

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let state: String
        }
        let tag_name: String
        let draft: Bool
        let body: String?
        let assets: [Asset]
    }

    struct Version: Comparable {
        let major: Int
        let minor: Int
        let patch: Int
        let beta: Int?

        init?(_ tag: String) {
            let text = tag.hasPrefix("v") ? tag.dropFirst() : tag[...]
            let fields = text.split(separator: "-", omittingEmptySubsequences: false)
            guard fields.count == 1 || fields.count == 2 else { return nil }
            let parts = fields[0].split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let major = Int(parts[0]), let minor = Int(parts[1]),
                  let patch = Int(parts[2]), (0...9999).contains(major), (0...9999).contains(minor),
                  (0...9999).contains(patch) else { return nil }
            self.major = major
            self.minor = minor
            self.patch = patch
            if fields.count == 2 {
                guard fields[1].hasPrefix("beta") else { return nil }
                let suffix = fields[1].dropFirst(4)
                if suffix.isEmpty { beta = 0 }
                else {
                    let numberText = suffix.dropFirst()
                    guard suffix.hasPrefix("."), numberText.utf8.allSatisfy({ (48...57).contains($0) }),
                          let number = Int(numberText), (1...9999).contains(number) else { return nil }
                    beta = number
                }
            } else { beta = nil }
        }

        static func < (left: Version, right: Version) -> Bool {
            (left.major, left.minor, left.patch, left.beta ?? 10_000) <
                (right.major, right.minor, right.patch, right.beta ?? 10_000)
        }
    }

    static let repository = URL(string: "https://github.com/wingsthy/codex-quota-widget")!
    static let maximumResponseBytes = 1_048_576
    private static let assetCharacters = CharacterSet(charactersIn:
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_.")

    static var isDeveloperIDBuild: Bool {
        Bundle.main.object(forInfoDictionaryKey: "QuotaDeveloperIDBuild") as? Bool == true
    }

    func updatePlan(installed: String, architecture: String) -> QuotaUpdatePlan? {
        guard let current = Version(installed), let next = Version(tag), next > current,
              self.architecture == architecture, ["arm64", "x86_64"].contains(architecture),
              let installer else { return nil }
        let version = "\(next.major).\(next.minor).\(next.patch)"
        let name = "Codex-Quota-\(version)-macOS-\(architecture)-self-signed-beta.dmg"
        let url = Self.repository.appendingPathComponent("releases/download/\(tag)/\(name)")
        guard installer.download == url, installer.checksum == url.appendingPathExtension("sha256") else { return nil }
        return QuotaUpdatePlan(version: version, installer: installer)
    }

    static func latest(in data: Data, installed: String, architecture: String,
                       developerID: Bool = isDeveloperIDBuild) throws -> QuotaRelease? {
        guard let current = Version(installed), ["arm64", "x86_64"].contains(architecture),
              data.count <= maximumResponseBytes else {
            throw URLError(.cannotParseResponse)
        }
        let releases = try JSONDecoder().decode([Release].self, from: data)
        let candidates = releases.compactMap { release -> (Version, QuotaRelease)? in
            guard !release.draft, let version = Version(release.tag_name), version > current else { return nil }
            let tag = release.tag_name
            let label = "\(version.major).\(version.minor).\(version.patch)"
            let prefix = "Codex-Quota-\(label)-macOS-\(architecture)"
            let uploaded = release.assets.filter { $0.state == "uploaded" }
            let uploadedNames = Set(uploaded.map(\.name))
            // GitHub asset order is arbitrary. A different signing identity
            // cannot be installed in place, even with a valid checksum.
            let asset = uploaded.first {
                ($0.name == prefix + "-notarized.dmg") == developerID &&
                $0.name.hasSuffix(".dmg") && $0.name.count <= 128 &&
                $0.name.unicodeScalars.allSatisfy(assetCharacters.contains) &&
                ($0.name == prefix + ".dmg" || $0.name.hasPrefix(prefix + "-")) &&
                uploadedNames.contains($0.name + ".sha256")
            }
            let releasesPage = repository.appendingPathComponent("releases")
            let page = releasesPage.appendingPathComponent("tag").appendingPathComponent(tag)
            let installer = asset.map { asset in
                let downloads = releasesPage.appendingPathComponent("download").appendingPathComponent(tag)
                return Installer(download: downloads.appendingPathComponent(asset.name),
                                 checksum: downloads.appendingPathComponent(asset.name + ".sha256"))
            }
            return (version, QuotaRelease(tag: tag, summary: String((release.body ?? "").prefix(2_000)),
                                         architecture: architecture, page: page, installer: installer))
        }
        // Keep the newest compatible download, or show release notes alone.
        let compatible = candidates.filter { $0.1.installer != nil }
        return (compatible.isEmpty ? candidates : compatible).max(by: { $0.0 < $1.0 })?.1
    }
}

struct QuotaUpdatePlan {
    let version: String
    let installer: QuotaRelease.Installer

    func digest(_ data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let hex = text.prefix(64)
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
        let line = "\(hex)  \(installer.download.lastPathComponent)"
        guard text == line || text == line + "\n" else { return nil }
        return hex.lowercased()
    }

    static func allowsRedirect(_ url: URL) -> Bool {
        url.scheme == "https" && url.user == nil && url.password == nil && url.port == nil &&
            ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host ?? "")
    }
}

enum QuotaUpdateFrequency: String, CaseIterable {
    case daily, weekly, monthly, never

    func nextCheck(after last: Date) -> Date? {
        switch self {
        case .daily: return last.addingTimeInterval(86_400)
        case .weekly: return last.addingTimeInterval(7 * 86_400)
        case .monthly: return Calendar(identifier: .gregorian).date(byAdding: .month, value: 1, to: last)
        case .never: return nil
        }
    }

    func isDue(lastCheck: Date?, now: Date) -> Bool {
        guard self != .never else { return false }
        guard let lastCheck, let next = nextCheck(after: lastCheck) else { return true }
        return now >= next
    }
}

final class QuotaUpdates: ObservableObject {
    enum Status: Equatable { case idle, checking, latest, release(QuotaRelease), failed }
    enum Delivery: Equatable {
        case idle, downloading, verifying, ready, installing, networkError, invalid, openError, checkSystem
        var busy: Bool { self == .downloading || self == .verifying || self == .installing }
    }
    @Published private(set) var status = Status.idle
    @Published private(set) var delivery = Delivery.idle {
        didSet { onReadyChange?(readyVersion, delivery == .installing) }
    }
    var onReadyChange: ((String?, Bool) -> Void)?
    var onInstallFailure: (() -> Void)?
    private let defaults: UserDefaults
    private static let checkKey = "quotaLastUpdateCheck"
    private static let pendingKey = "quotaPreparedUpdate"
    private static let endpoint = URL(string: "https://api.github.com/repos/wingsthy/codex-quota-widget/releases?per_page=10")!
    private let installed: String
    private let architecture: String
    private let app: URL
    private let helper: URL?
    private let configuration: URLSessionConfiguration
    private var frequency = QuotaUpdateFrequency.never
    private var timer: Timer?
    var scheduledCheck: Date? { timer?.isValid == true ? timer?.fireDate : nil }
    private var transfer = QuotaTransfer()
    private struct Pending: Codable {
        let release: QuotaRelease
        let payload: QuotaUpdatePlan.Payload
    }
    private var pending: Pending?

    static var bundledHelper: URL? {
        let target = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Codex Quota Overlay.app", isDirectory: true)
        guard !QuotaRelease.isDeveloperIDBuild, QuotaAppLocation.current.standardizedFileURL == target.standardizedFileURL,
              Bundle.main.object(forInfoDictionaryKey: "QuotaDragInstall") as? Bool == true else { return nil }
        return Bundle.main.url(forResource: "open-update", withExtension: "sh")
    }

    convenience init(defaults: UserDefaults = .standard) {
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        self.init(defaults: defaults,
                  installed: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                  architecture: architecture, app: QuotaAppLocation.current, helper: Self.bundledHelper,
                  configuration: .ephemeral)
    }

    init(defaults: UserDefaults, installed: String, architecture: String, app: URL,
         helper: URL?, configuration: URLSessionConfiguration) {
        self.defaults = defaults
        self.installed = installed
        self.architecture = architecture
        self.app = app
        self.helper = helper
        self.configuration = configuration
        if let data = defaults.data(forKey: Self.pendingKey), data.count < 65_536,
           let saved = try? JSONDecoder().decode(Pending.self, from: data) {
            pending = saved
        }
    }

    deinit { timer?.invalidate(); transfer.cancel() }

    var supportsInstallation: Bool { helper != nil }

    var availableUpdate: QuotaUpdatePlan? {
        guard case .release(let release) = status, helper != nil else { return nil }
        return release.updatePlan(installed: installed, architecture: architecture)
    }

    var readyVersion: String? { delivery == .ready ? availableUpdate?.version : nil }
    var preparedImage: URL? { pending?.payload.image }

    private func discard() {
        if pending != nil { defaults.removeObject(forKey: Self.pendingKey) }
        pending?.payload.remove()
        pending = nil
    }

    func setFrequency(_ value: QuotaUpdateFrequency) {
        frequency = value
        timer?.invalidate()
        guard delivery != .installing else { return }
        if value == .never {
            transfer.cancel()
            transfer = QuotaTransfer()
            discard()
            status = .idle
            delivery = .idle
            return
        }
        guard !delivery.busy, status != .checking else { schedule(); return }
        if let saved = pending, status == .idle {
            let release = saved.release
            if helper != nil, release.page == QuotaRelease.repository.appendingPathComponent("releases/tag/\(release.tag)"),
               let plan = release.updatePlan(installed: installed, architecture: architecture) {
                status = .release(release)
                verify(saved, plan: plan, restoring: true)
                return
            }
            discard()
        }
        check(ifDue: true)
    }

    // One low-frequency wake-up even if the user never changes foreground apps.
    private func schedule() {
        timer?.invalidate()
        guard frequency != .never else { return }
        let last = defaults.object(forKey: Self.checkKey) as? Date
        let delay = last.flatMap { frequency.nextCheck(after: $0) }?.timeIntervalSinceNow ?? 0
        // An overdue check can land during verification. Retry later without a busy loop.
        timer = Timer.scheduledTimer(withTimeInterval: delay > 0 ? delay : 60, repeats: false) { [weak self] _ in
            self?.timer = nil
            self?.check(ifDue: true)
        }
        timer?.tolerance = 60
    }

    func check(ifDue: Bool) {
        guard !ifDue || frequency != .never else { return }
        guard status != .checking, !delivery.busy else {
            if ifDue { schedule() }
            return
        }
        let now = Date()
        let last = defaults.object(forKey: Self.checkKey) as? Date
        if ifDue, !frequency.isDue(lastCheck: last, now: now), (last ?? now) <= now {
            if scheduledCheck == nil { schedule() }
            return
        }
        defaults.set(now, forKey: Self.checkKey)
        schedule()
        status = .checking
        delivery = .idle
        let installed = self.installed, architecture = self.architecture
        let config = configuration.copy() as! URLSessionConfiguration
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        var request = URLRequest(url: Self.endpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let token = transfer
        QuotaReleaseRequest.fetch(request, configuration: config, transfer: token) { [weak self] data in
            let result: Status
            if let data {
                do {
                    let release = try QuotaRelease.latest(in: data, installed: installed, architecture: architecture)
                    result = release.map(Status.release) ?? .latest
                } catch { result = .failed }
            } else { result = .failed }
            DispatchQueue.main.async { [weak self] in
                guard let self, token === self.transfer else { return }
                self.status = result
                if result == .failed, let pending = self.pending, self.helper != nil,
                   let plan = pending.release.updatePlan(installed: installed, architecture: architecture) {
                    self.status = .release(pending.release)
                    self.verify(pending, plan: plan, restoring: false)
                } else if let plan = self.availableUpdate {
                    if let pending = self.pending, pending.release.installer == plan.installer {
                        self.verify(pending, plan: plan, restoring: false)
                    } else {
                        self.discard()
                        self.downloadUpdate()
                    }
                } else { self.discard() }
            }
        }
    }

    func downloadUpdate() {
        guard !delivery.busy, delivery != .ready, let plan = availableUpdate,
              case .release(let release) = status else { return }
        delivery = .downloading
        let token = transfer
        plan.download(configuration: configuration.copy() as! URLSessionConfiguration, transfer: token) { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                guard let self, token === self.transfer else {
                    if case .success(let payload) = result { payload.remove() }
                    return
                }
                switch result {
                case .failure(let error): self.delivery = error == .invalid ? .invalid : .networkError
                case .success(let payload):
                    let candidate = Pending(release: release, payload: payload)
                    self.pending = candidate
                    self.verify(candidate, plan: plan, restoring: false)
                }
            }
        }
    }

    private func verify(_ candidate: Pending, plan: QuotaUpdatePlan, restoring: Bool) {
        guard let helper else { return }
        delivery = .verifying
        let token = transfer, app = self.app
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = plan.run(candidate.payload, helper: helper, installed: app, install: false)
            DispatchQueue.main.async { [weak self] in
                guard let self, token === self.transfer else { return }
                if result == .ready {
                    self.defaults.set(try? JSONEncoder().encode(candidate), forKey: Self.pendingKey)
                } else { self.discard() }
                self.delivery = result
                if restoring {
                    if result != .ready && self.frequency != .never { self.downloadUpdate() }
                    self.schedule()
                }
            }
        }
    }

    // A 1.6.114 client also hands off to the *new* image launcher. Consume only
    // that version's receipt, never the mounted image or unrelated preferences.
    static func consumePreparedUpdate(version: String, defaults: UserDefaults = .standard) {
        guard let data = defaults.data(forKey: pendingKey), data.count < 65_536,
              let saved = try? JSONDecoder().decode(Pending.self, from: data),
              let next = QuotaRelease.Version(saved.release.tag),
              "\(next.major).\(next.minor).\(next.patch)" == version else { return }
        defaults.removeObject(forKey: pendingKey)
        // A rollback can relaunch the old client before its next preferences flush.
        // An old cached release may already be due. Start a fresh interval
        // for that case so even an older restored client won't fetch it again.
        let now = Date()
        let last = defaults.object(forKey: checkKey) as? Date
        if QuotaUpdateFrequency.daily.isDue(lastCheck: last, now: now) { defaults.set(now, forKey: checkKey) }
        defaults.synchronize()
    }

    func installNow() {
        guard delivery == .ready, let plan = availableUpdate, let helper, let package = pending,
              package.release.installer == plan.installer else { return }
        Self.consumePreparedUpdate(version: plan.version, defaults: defaults)
        delivery = .installing
        let app = self.app
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = plan.run(package.payload, helper: helper, installed: app, install: true)
            // After a successful handoff this process will already have exited.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.discard()
                self.delivery = result
                self.schedule()
                self.onInstallFailure?()
            }
        }
    }
}

// Checking, fetching the checksum and downloading the image share one cancellation scope.
final class QuotaTransfer {
    private let lock = NSLock()
    private var cancelled = false
    private weak var task: URLSessionTask?

    func start(_ task: URLSessionTask) {
        lock.lock()
        defer { lock.unlock() }
        self.task = task
        if cancelled { task.cancel() } else { task.resume() }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        task?.cancel()
    }
}

// Only the running installed copy can hold this short-lived consent. Passing
// an argument to a DMG or creating a file alone must never authorize a swap.
final class QuotaUpdateConsent {
    static let prefix = "--quota-update-consent="
    let id = UUID()
    private let file: URL
    private let fd: Int32

    private static func url(_ id: UUID, _ version: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("QuotaConsent-\(id.uuidString)-\(version)")
    }

    init?(version: String) {
        guard QuotaRelease.Version(version) != nil else { return nil }
        file = Self.url(id, version)
        fd = Darwin.open(file.path, O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        guard fcntl(fd, F_SETLK, &lock) == 0 else { return nil }
    }

    deinit {
        if fd >= 0 {
            unlink(file.path)
            close(fd)
        }
    }

    static func consume(arguments: [String], version: String, installedPID: pid_t) -> Bool {
        guard let argument = arguments.first(where: { $0.hasPrefix(prefix) }),
              let id = UUID(uuidString: String(argument.dropFirst(prefix.count))),
              QuotaRelease.Version(version) != nil, installedPID > 0 else { return false }
        let file = url(id, version)
        let fd = Darwin.open(file.path, O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        var lock = flock()
        lock.l_type = Int16(F_RDLCK)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, (0...600).contains(time(nil) - info.st_mtimespec.tv_sec),
              fcntl(fd, F_GETLK, &lock) == 0, lock.l_type == Int16(F_WRLCK),
              lock.l_pid == installedPID else { return false }
        return unlink(file.path) == 0
    }
}

extension QuotaUpdatePlan {
    enum Failure: Error { case network, invalid }

    func download(configuration: URLSessionConfiguration = .ephemeral,
                  transfer: QuotaTransfer? = nil, completion: @escaping (Result<Payload, Failure>) -> Void) {
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 120
        QuotaReleaseRequest.fetch(URLRequest(url: installer.checksum), configuration: configuration,
                                  limit: 512, asset: true, transfer: transfer) { data in
            guard let data else { completion(.failure(.network)); return }
            guard let expected = digest(data) else { completion(.failure(.invalid)); return }
            let fm = FileManager.default
            let payload = Payload(id: UUID(), sha256: expected)
            let directory = payload.directory
            let image = directory.appendingPathComponent("update.dmg")
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            } catch { completion(.failure(.invalid)); return }
            func fail(_ error: Failure) {
            payload.remove()
                completion(.failure(error))
            }
            do {
                try Data().write(to: image, options: .withoutOverwriting)
                let file = try FileHandle(forWritingTo: image)
                var hash = SHA256()
                QuotaReleaseRequest.fetch(URLRequest(url: installer.download), configuration: configuration,
                                          limit: 64 * 1024 * 1024, asset: true, transfer: transfer, stream: { chunk in
                    try file.write(contentsOf: chunk)
                    hash.update(data: chunk)
                }) { result in
                    do {
                        try file.close()
                        guard result != nil else { fail(.network); return }
                        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
                            fail(.invalid)
                            return
                        }
                        // Keep the normal macOS review of downloaded software.
                        let quarantine: [String: Any] = [
                            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
                            kLSQuarantineDataURLKey as String: installer.download,
                            kLSQuarantineOriginURLKey as String: QuotaRelease.repository
                        ]
                        try (image as NSURL).setResourceValue(quarantine, forKey: .quarantinePropertiesKey)
                        completion(.success(payload))
                    } catch { fail(.invalid) }
                }
            } catch { fail(.invalid) }
        }
    }

    struct Payload: Codable {
        let id: UUID
        let sha256: String
        var directory: URL {
            FileManager.default.temporaryDirectory.appendingPathComponent("QuotaDownload-\(id.uuidString)", isDirectory: true)
        }
        var image: URL { directory.appendingPathComponent("update.dmg") }

        private var owned: Bool {
            var info = stat()
            return lstat(directory.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR &&
                info.st_uid == getuid() && info.st_mode & 0o077 == 0
        }

        func remove() {
            guard owned else { return }
            unlink(image.path)
            rmdir(directory.path)
        }

        func matches() -> Bool {
            guard owned else { return false }
            let fd = Darwin.open(image.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return false }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_size > 0, info.st_size <= 64 * 1024 * 1024 else { return false }
            var hash = SHA256()
            do {
                var remaining = Int(info.st_size)
                while remaining > 0 {
                    guard let chunk = try file.read(upToCount: min(262144, remaining)), !chunk.isEmpty else { return false }
                    hash.update(data: chunk)
                    remaining -= chunk.count
                }
            } catch { return false }
            return hash.finalize().map { String(format: "%02x", $0) }.joined() == sha256
        }
    }

    // Both paths recheck the bytes and pinned signatures. Only an explicit
    // click creates consent and lets the helper open the verified installer.
    func run(_ payload: Payload, helper: URL, installed: URL, install: Bool) -> QuotaUpdates.Delivery {
        guard payload.matches() else { return .invalid }
        let consent = install ? QuotaUpdateConsent(version: version) : nil
        guard !install || consent != nil else { return .openError }
        defer { withExtendedLifetime(consent) {} }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [helper.path, installed.path, version] +
            (consent.map { ["--open", $0.id.uuidString] } ?? ["--verify-only"])
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()]
        process.currentDirectoryURL = payload.directory
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return .openError }
        process.waitUntilExit()
        guard process.terminationReason == .exit else { return .openError }
        switch process.terminationStatus {
        // open -W can return zero after a dismissed macOS prompt. The old
        // process is still here, so show conditional help, never claim success.
        case 0: return install ? .checkSystem : .ready
        case 11: return .invalid
        case 13 where install: return .checkSystem
        default: return .openError
        }
    }
}

// The delegate queue serializes both bounded in-memory responses and disk writes.
final class QuotaReleaseRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var data = Data()
    private var rejected = false
    private var remaining: Int
    private let asset: Bool
    private let stream: ((Data) throws -> Void)?
    private let completion: (Data?) -> Void

    private init(limit: Int, asset: Bool, stream: ((Data) throws -> Void)?, completion: @escaping (Data?) -> Void) {
        remaining = limit
        self.asset = asset
        self.stream = stream
        self.completion = completion
    }

    static func fetch(_ request: URLRequest, configuration: URLSessionConfiguration,
                      limit: Int = QuotaRelease.maximumResponseBytes, asset: Bool = false, transfer: QuotaTransfer? = nil,
                      stream: ((Data) throws -> Void)? = nil, completion: @escaping (Data?) -> Void) {
        let loader = Self(limit: limit, asset: asset, stream: stream, completion: completion)
        let session = URLSession(configuration: configuration, delegate: loader, delegateQueue: nil)
        let task = session.dataTask(with: request)
        if let transfer { transfer.start(task) } else { task.resume() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        rejected = (response as? HTTPURLResponse)?.statusCode != 200 ||
            response.expectedContentLength > Int64(remaining)
        completionHandler(rejected ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard !rejected else { return }
        do {
            guard chunk.count <= remaining else { throw URLError(.dataLengthExceedsMaximum) }
            remaining -= chunk.count
            if let stream { try stream(chunk) } else { data.append(chunk) }
        } catch {
            rejected = true
            data.removeAll(keepingCapacity: false)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        completion(error == nil && !rejected ? data : nil)
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard asset, let url = request.url, QuotaUpdatePlan.allowsRedirect(url) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
