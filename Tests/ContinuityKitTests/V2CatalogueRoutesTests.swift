import ContinuityKit
import XCTest

final class V2CatalogueRoutesTests: XCTestCase {
    private struct Library: ContinuityV2CatalogueProviding {
        func catalogue() async throws -> (version: String, entries: [ContinuityV2CatalogueEntry]) {
            ("r1", ["a", "b"].map { .init(key: $0, identity: .init(system: "com.provenance.gc", title: $0, sizeBytes: 1), hasArtwork: false) })
        }
        func artwork(for key: String) async throws -> (data: Data, contentType: String)? { nil }
    }

    func testAnonymousPagesAndInvalidCredentials() async throws {
        let key = ContinuityPeerIdentity(name: "TV").publicKeyData
        let host = ContinuityV2HostAuthorization(server: .init(pid: ContinuityV2AuthPeer.peerID(for: key), app: "icube", name: "TV", publicKey: key), policy: { _ in .ask })
        let routes = ContinuityV2CatalogueRoutes(provider: Library(), authorization: host, sharingEnabled: { true }, allowsAnonymousBrowse: { true })
        var request = ContinuityV2Request(method: "GET", path: "/continuity/v2/catalog", query: ["systems": "com.provenance.gc", "limit": "1"])
        let first = await routes.handle(request)
        let page = try JSONDecoder().decode(ContinuityV2CataloguePage.self, from: XCTUnwrap(first.bodyData))
        XCTAssertEqual(page.entries.map(\.key), ["a"])
        request.query["cursor"] = try XCTUnwrap(page.nextCursor)
        let second = await routes.handle(request)
        let last = try JSONDecoder().decode(ContinuityV2CataloguePage.self, from: XCTUnwrap(second.bodyData))
        XCTAssertEqual(last.entries.map(\.key), ["b"])
        request.headers["authorization"] = "Bearer expired"
        let denied = await routes.handle(request)
        XCTAssertEqual(denied.status, 401)
    }
}
