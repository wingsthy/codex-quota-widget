import Foundation

private final class UsageFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        precondition(url.path == "/v1/usage" && url.query == nil && request.httpMethod == "GET")
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        let status = url.host == "denied.invalid" ? 401 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"mode":"quota_limited","quota":{"remaining":7,"used":3,"limit":10}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct QuotaGatewayUsageTests {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UsageFixture.self]
        let usage = try await QuotaGateway.read(from: URL(string: "https://wallet.invalid/dashboard")!, key: "fixture", configuration: config)
        precondition(usage.quota?.remaining == 7 && usage.quota?.used == 3 && usage.quota?.limit == 10)
        do {
            _ = try await QuotaGateway.read(from: URL(string: "https://denied.invalid/dashboard")!, key: "fixture", configuration: config)
            preconditionFailure("A rejected key cannot produce a reading")
        } catch QuotaGateway.Failure.invalidKey {}
        print("Gateway read uses the selected origin, a single key and the read-only usage request; a rejected key yields no reading.")
    }
}
