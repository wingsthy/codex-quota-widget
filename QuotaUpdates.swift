import Foundation
import Combine
import CryptoKit
import CoreServices

struct QuotaRelease: Equatable {
    struct Installer: Equatable {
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

final class QuotaUpdates: ObservableObject {
    enum Status: Equatable { case idle, checking, latest, release(QuotaRelease), failed }
    enum Delivery: Equatable {
        case idle, downloading, verifying, networkError, invalid, openError
        var busy: Bool { self == .downloading || self == .verifying }
    }
    @Published private(set) var status = Status.idle
    @Published private(set) var delivery = Delivery.idle
    private let defaults: UserDefaults
    private static let checkKey = "quotaLastUpdateCheck"
    private static let endpoint = URL(string: "https://api.github.com/repos/wingsthy/codex-quota-widget/releases?per_page=10")!

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func automaticCheckDue(lastCheck: Date?, now: Date) -> Bool {
        lastCheck.map { now.timeIntervalSince($0) >= 86_400 } ?? true
    }

    private var installed: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
    private var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    var availableUpdate: QuotaUpdatePlan? {
        let target = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Codex Quota Overlay.app", isDirectory: true)
        guard case .release(let release) = status, !QuotaRelease.isDeveloperIDBuild,
              Bundle.main.bundleURL.standardizedFileURL == target.standardizedFileURL,
              Bundle.main.object(forInfoDictionaryKey: "QuotaDragInstall") as? Bool == true,
              Bundle.main.url(forResource: "open-update", withExtension: "sh") != nil else { return nil }
        return release.updatePlan(installed: installed, architecture: architecture)
    }

    func downloadUpdate() {
        guard !delivery.busy, let plan = availableUpdate,
              let helper = Bundle.main.url(forResource: "open-update", withExtension: "sh") else { return }
        delivery = .downloading
        plan.download { [weak self] result in
            switch result {
            case .failure(let error):
                DispatchQueue.main.async { self?.delivery = error == .invalid ? .invalid : .networkError }
            case .success(let directory):
                DispatchQueue.main.async { self?.delivery = .verifying }
                let result = plan.open(directory: directory, helper: helper, installed: Bundle.main.bundleURL)
                DispatchQueue.main.async { self?.delivery = result }
            }
        }
    }

    func check(ifDue: Bool) {
        guard status != .checking, !delivery.busy else { return }
        let now = Date()
        let lastCheck = defaults.object(forKey: Self.checkKey) as? Date
        guard !ifDue || Self.automaticCheckDue(lastCheck: lastCheck, now: now) else { return }
        defaults.set(now, forKey: Self.checkKey)
        status = .checking
        delivery = .idle
        let installed = self.installed, architecture = self.architecture
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        var request = URLRequest(url: Self.endpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        QuotaReleaseRequest.fetch(request, configuration: config) { [weak self] data in
            let result: Status
            if let data {
                do {
                    let release = try QuotaRelease.latest(in: data, installed: installed, architecture: architecture)
                    result = release.map(Status.release) ?? .latest
                } catch { result = .failed }
            } else { result = .failed }
            DispatchQueue.main.async { [weak self] in self?.status = result }
        }
    }
}

extension QuotaUpdatePlan {
    enum Failure: Error { case network, invalid }

    func download(configuration: URLSessionConfiguration = .ephemeral,
                  completion: @escaping (Result<URL, Failure>) -> Void) {
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 120
        QuotaReleaseRequest.fetch(URLRequest(url: installer.checksum), configuration: configuration,
                                  limit: 512, asset: true) { data in
            guard let data else { completion(.failure(.network)); return }
            guard let expected = digest(data) else { completion(.failure(.invalid)); return }
            let fm = FileManager.default
            let directory = fm.temporaryDirectory.appendingPathComponent("QuotaDownload-\(UUID())", isDirectory: true)
            let image = directory.appendingPathComponent("update.dmg")
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            } catch { completion(.failure(.invalid)); return }
            func fail(_ error: Failure) {
                try? fm.removeItem(at: directory)
                completion(.failure(error))
            }
            do {
                try Data().write(to: image, options: .withoutOverwriting)
                let file = try FileHandle(forWritingTo: image)
                var hash = SHA256()
                QuotaReleaseRequest.fetch(URLRequest(url: installer.download), configuration: configuration,
                                          limit: 64 * 1024 * 1024, asset: true, stream: { chunk in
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
                        completion(.success(directory))
                    } catch { fail(.invalid) }
                }
            } catch { fail(.invalid) }
        }
    }

    // The caller is on the download delegate queue. The helper owns unmount
    // and cleanup even if the indicator quits during the confirmed upgrade.
    func open(directory: URL, helper: URL, installed: URL) -> QuotaUpdates.Delivery {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [helper.path, installed.path, version, "--open"]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()]
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch {
            try? FileManager.default.removeItem(at: directory)
            return .openError
        }
        process.waitUntilExit()
        switch process.terminationStatus {
        case 0: return .idle
        case 11: return .invalid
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
                      limit: Int = QuotaRelease.maximumResponseBytes, asset: Bool = false,
                      stream: ((Data) throws -> Void)? = nil, completion: @escaping (Data?) -> Void) {
        let loader = Self(limit: limit, asset: asset, stream: stream, completion: completion)
        let session = URLSession(configuration: configuration, delegate: loader, delegateQueue: nil)
        session.dataTask(with: request).resume()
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
