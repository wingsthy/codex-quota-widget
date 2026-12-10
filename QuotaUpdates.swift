import Foundation
import Combine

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

    private struct Version: Comparable {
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

    static func latest(in data: Data, installed: String, architecture: String) throws -> QuotaRelease? {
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
            let asset = uploaded.first {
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

final class QuotaUpdates: ObservableObject {
    enum Status: Equatable { case idle, checking, latest, release(QuotaRelease), failed }
    @Published private(set) var status = Status.idle
    private let defaults: UserDefaults
    private static let checkKey = "quotaLastUpdateCheck"
    private static let endpoint = URL(string: "https://api.github.com/repos/wingsthy/codex-quota-widget/releases?per_page=10")!

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func automaticCheckDue(lastCheck: Date?, now: Date) -> Bool {
        lastCheck.map { now.timeIntervalSince($0) >= 86_400 } ?? true
    }

    func check(ifDue: Bool) {
        guard status != .checking else { return }
        let now = Date()
        let lastCheck = defaults.object(forKey: Self.checkKey) as? Date
        guard !ifDue || Self.automaticCheckDue(lastCheck: lastCheck, now: now) else { return }
        defaults.set(now, forKey: Self.checkKey)
        status = .checking
        let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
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

// A URLSession owns its delegate through completion. All accumulation is on
// the session's serial delegate queue and stops at the release feed limit.
final class QuotaReleaseRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var data = Data()
    private var rejected = false
    private let completion: (Data?) -> Void

    private init(completion: @escaping (Data?) -> Void) {
        self.completion = completion
    }

    static func fetch(_ request: URLRequest, configuration: URLSessionConfiguration, completion: @escaping (Data?) -> Void) {
        let loader = Self(completion: completion)
        let session = URLSession(configuration: configuration, delegate: loader, delegateQueue: nil)
        session.dataTask(with: request).resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        rejected = (response as? HTTPURLResponse)?.statusCode != 200 ||
            response.expectedContentLength > Int64(QuotaRelease.maximumResponseBytes)
        completionHandler(rejected ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard !rejected else { return }
        guard chunk.count <= QuotaRelease.maximumResponseBytes - data.count else {
            rejected = true
            data.removeAll(keepingCapacity: false)
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        completion(error == nil && !rejected ? data : nil)
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
