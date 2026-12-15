import Foundation
import CryptoKit

@main
struct QuotaUpdatesTests {
    static func main() throws {
        func release(_ tag: String, asset: String, state: String = "uploaded", draft: Bool = false,
                     checksumState: String? = nil, earlierAssets: [[String: String]] = []) -> [String: Any] {
            var assets = earlierAssets
            assets.append(["name": asset, "state": state, "browser_download_url": "https://elsewhere.invalid/misleading"])
            if let checksumState {
                assets.append(["name": asset + ".sha256", "state": checksumState,
                               "browser_download_url": "https://elsewhere.invalid/checksum"])
            }
            return ["tag_name": tag, "body": "Release notes", "draft": draft, "assets": assets]
        }

        let data = try JSONSerialization.data(withJSONObject: [
            release("v1.2.9-beta", asset: "Codex-Quota-1.2.9-macOS-arm64-self-signed-beta.dmg"),
            release("v1.2.10-beta", asset: "Codex-Quota-1.2.10-macOS-arm64-self-signed-beta.dmg", checksumState: "uploaded"),
            release("v1.2.11-beta", asset: "Codex-Quota-1.2.11-macOS-arm64.dmg", checksumState: "new"),
            release("v1.3.0", asset: "Codex-Quota-1.3.0-macOS-x86_64.dmg", checksumState: "new"),
            release("v2.0.0", asset: "Codex-Quota-2.0.0-macOS-arm64.dmg", draft: true),
            release("v2.1.0", asset: "Codex-Quota-2.1.0-macOS-arm64.dmg", state: "new"),
            release("v2.2.0", asset: "Codex-Quota-2.2.0-macOS-arm64-../../payload.dmg"),
            release("v2.3.0/other", asset: "Codex-Quota-2.3.0-macOS-arm64.dmg")
        ])
        let arm = try QuotaRelease.latest(in: data, installed: "1.2.8", architecture: "arm64")
        precondition(arm?.tag == "v1.2.10-beta" && arm?.architecture == "arm64")
        let item = arm!.installer!
        let plan = arm!.updatePlan(installed: "1.2.9", architecture: "arm64")
        precondition(plan?.version == "1.2.10")
        precondition(arm!.updatePlan(installed: "1.2.10", architecture: "arm64") == nil)
        precondition(arm!.updatePlan(installed: "1.2.9", architecture: "x86_64") == nil)
        let unsafe = QuotaRelease(tag: arm!.tag, summary: "", architecture: "arm64", page: arm!.page,
                                  installer: .init(download: URL(string: "https://elsewhere.invalid/\(item.download.lastPathComponent)")!,
                                                   checksum: item.checksum))
        precondition(unsafe.updatePlan(installed: "1.2.9", architecture: "arm64") == nil)
        let digest = String(repeating: "ab", count: 32)
        let manifest = "\(digest)  \(item.download.lastPathComponent)\n"
        precondition(plan?.digest(Data(manifest.utf8)) == digest)
        for invalid in [manifest + manifest, digest, manifest.replacingOccurrences(of: "arm64", with: "x86_64"),
                        "zzz" + manifest, manifest.replacingOccurrences(of: "ab", with: "xz")] {
            precondition(plan?.digest(Data(invalid.utf8)) == nil)
        }
        precondition(QuotaUpdatePlan.allowsRedirect(URL(string: "https://release-assets.githubusercontent.com/path?token=fixture")!))
        for denied in ["http://github.com/file", "https://github.com.bad.invalid/file",
                       "https://user@github.com/file", "https://github.com:444/file"] {
            precondition(!QuotaUpdatePlan.allowsRedirect(URL(string: denied)!))
        }
        precondition(arm?.summary == "Release notes" && arm?.installer?.download.host == "github.com")
        precondition(arm?.installer?.download.lastPathComponent == "Codex-Quota-1.2.10-macOS-arm64-self-signed-beta.dmg")
        precondition(arm?.installer?.checksum.lastPathComponent == "Codex-Quota-1.2.10-macOS-arm64-self-signed-beta.dmg.sha256")
        precondition(arm?.installer?.checksum.host == "github.com")
        let intel = try QuotaRelease.latest(in: data, installed: "1.2.8", architecture: "x86_64")
        precondition(intel?.tag == "v2.2.0" && intel?.architecture == "x86_64")
        precondition(intel?.installer == nil && intel?.page.host == "github.com")
        let pendingIntel = try JSONSerialization.data(withJSONObject: [
            release("v1.3.0", asset: "Codex-Quota-1.3.0-macOS-x86_64.dmg", checksumState: "new")
        ])
        let notes = try QuotaRelease.latest(in: pendingIntel, installed: "1.2.8", architecture: "x86_64")
        precondition(notes?.tag == "v1.3.0" && notes?.installer == nil)

        let mixed = release("v1.7.0", asset: "Codex-Quota-1.7.0-macOS-arm64-ready.dmg", checksumState: "uploaded", earlierAssets: [
            ["name": "Codex-Quota-1.7.0-macOS-arm64-pending.dmg", "state": "uploaded"],
            ["name": "Codex-Quota-1.7.0-macOS-arm64-pending.dmg.sha256", "state": "new"]
        ])
        let mixedData = try JSONSerialization.data(withJSONObject: [mixed])
        let completePair = try QuotaRelease.latest(in: mixedData, installed: "1.6.47", architecture: "arm64")
        precondition(completePair?.installer?.download.lastPathComponent == "Codex-Quota-1.7.0-macOS-arm64-ready.dmg")
        precondition(completePair?.installer?.checksum.lastPathComponent == "Codex-Quota-1.7.0-macOS-arm64-ready.dmg.sha256")
        let developer = "Codex-Quota-1.7.0-macOS-arm64-notarized.dmg"
        let local = "Codex-Quota-1.7.0-macOS-arm64-self-signed-beta.dmg"
        for (first, second) in [(developer, local), (local, developer)] {
            let channels = try JSONSerialization.data(withJSONObject: [
                release("v1.7.0-beta", asset: second, checksumState: "uploaded", earlierAssets: [
                    ["name": first, "state": "uploaded"], ["name": first + ".sha256", "state": "uploaded"]
                ])
            ])
            for signed in [true, false] {
                let match = try QuotaRelease.latest(in: channels, installed: "1.6.108", architecture: "arm64", developerID: signed)
                precondition(match?.installer?.download.lastPathComponent == (signed ? developer : local))
            }
        }
        for (signed, other) in [(true, local), (false, developer)] {
            let otherData = try JSONSerialization.data(withJSONObject: [
                release("v1.7.0-beta", asset: other, checksumState: "uploaded")
            ])
            let info = try QuotaRelease.latest(in: otherData, installed: "1.6.108", architecture: "arm64", developerID: signed)
            precondition(info != nil && info?.installer == nil, "Do not direct users to a different signing identity")
        }
        let current = try QuotaRelease.latest(in: data, installed: "2.2.0", architecture: "arm64")
        precondition(current == nil)
        let appleOnly = try JSONSerialization.data(withJSONObject: [
            release("v1.4.0", asset: "Codex-Quota-1.4.0-macOS-arm64.dmg")
        ])
        let newerWithoutInstaller = try QuotaRelease.latest(in: appleOnly, installed: "1.3.0", architecture: "x86_64")
        precondition(newerWithoutInstaller?.tag == "v1.4.0",
                     "A newer release without a matching installer must remain discoverable")
        precondition(newerWithoutInstaller?.installer == nil && newerWithoutInstaller?.page.host == "github.com")
        do {
            _ = try QuotaRelease.latest(in: data, installed: "", architecture: "arm64")
            preconditionFailure("An invalid installed version must not offer an update")
        } catch is URLError {}

        let now = Date(timeIntervalSince1970: 200_000)
        precondition(QuotaUpdates.automaticCheckDue(lastCheck: nil, now: now))
        precondition(QuotaUpdates.automaticCheckDue(lastCheck: now.addingTimeInterval(-86_400), now: now))
        precondition(!QuotaUpdates.automaticCheckDue(lastCheck: now.addingTimeInterval(-86_399), now: now))
        precondition(!QuotaUpdates.automaticCheckDue(lastCheck: now.addingTimeInterval(10), now: now))
        precondition(fetch("small") == Data("[]".utf8))
        precondition(fetch("rate-limited") == nil)
        precondition(fetch("declared-oversize") == nil)
        precondition(fetch("streamed-oversize") == nil)
        for scenario in 1...5 { try testDownload(scenario) }
        print("Quota update policy tests passed")
    }

    private static func testDownload(_ scenario: Int) throws {
        let version = "4.0.\(scenario)"
        let url = QuotaRelease.repository.appendingPathComponent("releases/download/v\(version)-beta/Codex-Quota-\(version)-macOS-arm64-self-signed-beta.dmg")
        let plan = QuotaUpdatePlan(version: version, installer: .init(download: url, checksum: url.appendingPathExtension("sha256")))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateFixture.self]
        let ready = DispatchSemaphore(value: 0)
        var result: Result<URL, QuotaUpdatePlan.Failure>?
        plan.download(configuration: config) { result = $0; ready.signal() }
        precondition(ready.wait(timeout: .now() + 8) == .success, "Timed out downloading fixture \(scenario)")
        switch (scenario, result) {
        case (1, .success(let directory)):
            defer { try? FileManager.default.removeItem(at: directory) }
            let image = directory.appendingPathComponent("update.dmg")
            let contents = try Data(contentsOf: image)
            precondition(contents == UpdateFixture.contents)
            let attributes = try (image as NSURL).resourceValues(forKeys: [.quarantinePropertiesKey])
            precondition(attributes[.quarantinePropertiesKey] != nil)
        case (2, .failure(.invalid)), (3, .failure(.network)), (4, .failure(.network)), (5, .failure(.invalid)):
            break
        default: preconditionFailure("Unexpected fixture \(scenario) result \(String(describing: result))")
        }
    }

    private static func fetch(_ kind: String) -> Data? {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseFeedFixture.self]
        config.timeoutIntervalForResource = 10
        let request = URLRequest(url: URL(string: "https://release-feed.fixture.invalid/\(kind)")!)
        let ready = DispatchSemaphore(value: 0)
        var result: Data?
        QuotaReleaseRequest.fetch(request, configuration: config) { data in
            result = data
            ready.signal()
        }
        precondition(ready.wait(timeout: .now() + 3) == .success,
                     "Fixture \(kind) must finish before the request timeout")
        return result
    }
}

private final class UpdateFixture: URLProtocol, @unchecked Sendable {
    static let contents = Data("signed fixture".utf8)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let manifest = url.pathExtension == "sha256"
        let scenario = url.lastPathComponent
        let oversized = scenario.contains("4.0.4-") && !manifest
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: oversized ? ["Content-Length": "67108865"] : nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if manifest {
            let hex = SHA256.hash(data: Self.contents).map { String(format: "%02x", $0) }.joined()
            let name = scenario.contains("4.0.5-") ? "wrong.dmg" : url.deletingPathExtension().lastPathComponent
            client?.urlProtocol(self, didLoad: Data("\(hex)  \(name)\n".utf8))
        } else {
            client?.urlProtocol(self, didLoad: Self.contents.prefix(4))
            if scenario.contains("4.0.3-") {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            client?.urlProtocol(self, didLoad: scenario.contains("4.0.2-") ? Data("changed".utf8) : Self.contents.dropFirst(4))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class ReleaseFeedFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "release-feed.fixture.invalid"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let route = url.lastPathComponent
        let status = route == "rate-limited" ? 429 : 200
        let limit = QuotaRelease.maximumResponseBytes
        let headers = route == "declared-oversize" ? ["Content-Length": String(limit + 1)] : nil
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        switch route {
        case "small", "rate-limited", "declared-oversize":
            client?.urlProtocol(self, didLoad: Data("[]".utf8))
            client?.urlProtocolDidFinishLoading(self)
        case "streamed-oversize":
            client?.urlProtocol(self, didLoad: Data(repeating: 0, count: limit / 2))
            client?.urlProtocol(self, didLoad: Data(repeating: 0, count: limit / 2 + 1))
        default:
            break
        }
    }

    override func stopLoading() {}
}
