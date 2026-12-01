@testable import ContinuityKit
import Foundation
import XCTest

private final class CatalogueFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        let mode = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value
        let limit = 1 << 20
        let base = Data(#"{"catalogVersion":"1","entries":[]}"#.utf8)
        var headers = ["Content-Type": "application/json"]
        var body = base
        if mode == "declared" { headers["Content-Length"] = String(limit + 1) }
        else { body.append(Data(repeating: 32, count: limit - base.count + (mode == "streamed" ? 1 : 0))) }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class V2AnonymousTransportTests: XCTestCase {
    func testRejectsTunnelAndLoopbackScopes() {
        for scope in ["utun0", "lo0", "999999"] {
            let origin = URL(string: "http://[fe80::2%25" + scope + "]:8484")!
            XCTAssertThrowsError(try ContinuityV2AnonymousCatalogueClient(origin: origin))
        }
    }

    func testAnonymousDelegateDeclinesRedirects() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let source = try XCTUnwrap(URL(string: "http://fixture.local:8484"))
        let target = try XCTUnwrap(URL(string: "https://example.invalid"))
        let response = try XCTUnwrap(HTTPURLResponse(url: source, statusCode: 302, httpVersion: nil, headerFields: ["Location": target.absoluteString]))
        let task = session.dataTask(with: source)
        defer { task.cancel() }
        let redirected = await withCheckedContinuation { continuation in
            LocalRequestDelegate().urlSession(session, task: task, willPerformHTTPRedirection: response,
                newRequest: URLRequest(url: target)) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(redirected)
    }

    func testBoundedAnonymousCatalogueReplies() async throws {
        guard let origin = LANFilter.baseURLs(port: 8484, hostName: nil).first else { throw XCTSkip("No active IPv4 LAN interface") }
        let client = try ContinuityV2AnonymousCatalogueClient(origin: origin, protocolClasses: [CatalogueFixtureProtocol.self])
        let exact = try await client.page(systems: ["gc"], search: "exact")
        XCTAssertTrue(exact.entries.isEmpty)
        for mode in ["declared", "streamed"] {
            do {
                _ = try await client.page(systems: ["gc"], search: mode)
                XCTFail("Oversized catalogue should fail")
            } catch ContinuityV2AnonymousCatalogueClient.Failure.oversizedResponse {}
        }
    }
}
