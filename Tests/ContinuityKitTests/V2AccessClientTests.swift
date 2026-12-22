import ContinuityKit
import Foundation
import XCTest

private actor PairingDisplay {
    var code = ""
    func show(_ code: String) { self.code = code }
}

private actor LocalAccessConnection: ContinuityV2AccessClient.Connection {
    let routes: ContinuityV2AccessRoutes
    let server: ContinuityV2AuthPeer
    var corruptConfirmation = false
    private(set) var authenticatedPaths: [String] = []

    init(routes: ContinuityV2AccessRoutes, server: ContinuityV2AuthPeer) {
        self.routes = routes
        self.server = server
    }

    func damageConfirmation() { corruptConfirmation = true }

    func sendPairing(_ request: ContinuityV2Request) async throws -> ContinuityResponse {
        let response = await forward(request)
        if corruptConfirmation && request.path.hasSuffix("/complete") {
            return .init(status: 200, body: Data(#"{"proof":"AA==","signature":"AA=="}"#.utf8))
        }
        return response
    }

    func sendAuthenticated(_ request: ContinuityV2Request, peer: ContinuityV2AuthPeer) async throws -> ContinuityResponse {
        XCTAssertEqual(peer.publicKey, server.publicKey)
        authenticatedPaths.append(request.path)
        return await forward(request)
    }

    private func forward(_ request: ContinuityV2Request) async -> ContinuityResponse {
        let remote = ContinuityV2Request(method: request.method, path: request.path, query: request.query,
                                         headers: request.headers, body: request.body, remoteAddress: "fixture")
        let response = await routes.handle(remote)
        return .init(status: response.status, headers: response.headers, body: response.bodyData ?? Data())
    }
}

final class V2AccessClientTests: XCTestCase {
    private func fixture(
        trusted: Bool,
        approval: (@Sendable (ContinuityV2HostAuthorization.Approval) async -> Set<String>)? = nil
    ) throws -> (ContinuityV2AccessClient, LocalAccessConnection, PairingDisplay) {
        let host = ContinuityPeerIdentity(name: "TV")
        let display = PairingDisplay()
        let routes = ContinuityV2AccessRoutes(identity: host, app: "icube", sharingEnabled: { true },
            policy: { _ in trusted ? .grant(["browse"]) : .ask }, approvePairing: { _ in true },
            displayPIN: { _, pin in await display.show(pin) }, savePeer: { _ in }, approveAccess: approval)
        let peer = ContinuityV2AuthPeer(pid: ContinuityV2AuthPeer.peerID(for: host.publicKeyData),
                                        app: "icube", name: host.name, publicKey: host.publicKeyData)
        let record = try XCTUnwrap(ContinuityV2DiscoveryRecord(app: .icube, peerID: peer.pid))
        let connection = LocalAccessConnection(routes: routes, server: peer)
        return (.init(connection: connection, identity: .init(name: "Phone"), app: .ifly, remote: record), connection, display)
    }

    func testBrowseApprovalIsCollectedWithoutPIN() async throws {
        let (client, connection, _) = try fixture(trusted: false) { Set($0.scopes) }
        let token = try await client.authorize(peer: connection.server, scopes: ["browse"])
        XCTAssertEqual(token.scopes, ["browse"])
        let paths = await connection.authenticatedPaths
        XCTAssertEqual(paths, [
            "/continuity/v2/auth/start", "/continuity/v2/auth/complete", "/continuity/v2/auth/complete"
        ])
    }

    func testPairThenAuthorizeOverTheSelectedConnection() async throws {
        let (client, connection, display) = try fixture(trusted: true)
        let paired = try await client.pair { label in
            XCTAssertTrue(label.hasPrefix("icube · "))
            return await display.code
        }
        XCTAssertEqual(paired.name, "icube · " + paired.pid.prefix(12))
        let token = try await client.authorize(peer: paired, scopes: ["browse"])
        XCTAssertEqual(token.scopes, ["browse"])
        let paths = await connection.authenticatedPaths
        XCTAssertEqual(paths, ["/continuity/v2/auth/start", "/continuity/v2/auth/complete"])
    }

    func testRejectsInvalidConfirmationAndOtherPeers() async throws {
        let (client, connection, display) = try fixture(trusted: false)
        await connection.damageConfirmation()
        do {
            _ = try await client.pair { _ in await display.code }
            XCTFail("Expected mutual confirmation to fail")
        } catch ContinuityV2PINPairing.Failure.invalidExchange {}
        let other = ContinuityPeerIdentity(name: "Other")
        let wrong = ContinuityV2AuthPeer(pid: ContinuityV2AuthPeer.peerID(for: other.publicKeyData), app: "icube",
                                         name: other.name, publicKey: other.publicKeyData)
        do {
            _ = try await client.authorize(peer: wrong, scopes: ["browse"])
            XCTFail("Expected the selected peer to be enforced")
        } catch ContinuityV2AccessClient.Failure.unexpectedPeer {}
        do {
            _ = try await client.authorize(peer: connection.server, scopes: ["browse"])
            XCTFail("Expected a request for pairing")
        } catch ContinuityV2AccessClient.Failure.pairingRequired {}
    }
}
