import ContinuityKit
import CryptoKit
import Foundation
import XCTest

private actor OfferedGame: ContinuityV2SessionProviding, ContinuityV2TransferProviding {
    let session = ContinuityV2Session(key: "disc", identity: .init(system: "com.provenance.gamecube", title: "Fixture", sizeBytes: 0))
    var offer: ContinuityV2ActiveSession?
    var changeWhileMinting = false

    func restart(changeWhileMinting: Bool) {
        offer = .init(description: session)
        self.changeWhileMinting = changeWhileMinting
    }

    func currentSession() -> ContinuityV2ActiveSession? { offer }
    func isShared(key: String) -> Bool { false }
    func transfer(key: String, include: Set<String>, grant: ContinuityV2HostAuthorization.Grant) -> ContinuityV2HostedTransfer? { nil }

    func mint(_ active: ContinuityV2ActiveSession, grant: ContinuityV2HostAuthorization.Grant) throws -> ContinuityV2HostedTransfer? {
        if changeWhileMinting { restart(changeWhileMinting: false) }
        let file = ContinuityV2TransferManifest.File(path: "disc.iso", kind: "game", sizeBytes: 0,
                                                     sha256: ContinuityHash.sha256Hex(of: Data()), required: true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manifest = try ContinuityV2TransferManifest(key: session.key, identity: session.identity, files: [file])
        try Data().write(to: url)
        return .init(manifest: manifest, files: [file.path: url]) { try? FileManager.default.removeItem(at: url) }
    }
}

final class V2SessionRouteTests: XCTestCase {
    func testGenerationChangeDuringMintAndBeforeDownload() async throws {
        let key = Curve25519.Signing.PrivateKey()
        func peer(_ key: Curve25519.Signing.PrivateKey) -> ContinuityV2AuthPeer {
            let data = key.publicKey.rawRepresentation
            return .init(pid: ContinuityV2AuthPeer.peerID(for: data), app: "icube", name: "Fixture", publicKey: data)
        }
        let client = peer(key), server = peer(.init())
        let auth = ContinuityV2HostAuthorization(server: server, policy: { _ in .grant(["continue"]) })
        let challenge = try await auth.start(source: "fixture", client: client, scopes: ["continue"])
        let transcript = try ContinuityV2AuthTranscript(authID: challenge.authId, client: client, server: server, nonce: challenge.nonce, scopes: ["continue"])
        guard case .authorized(let grant) = try await auth.complete(authId: challenge.authId, signature: key.signature(for: transcript.bytes)) else {
            return XCTFail("Expected session grant")
        }
        let game = OfferedGame()
        let routes = ContinuityV2TransferRoutes(provider: game, authorization: auth, sharingEnabled: { false }, sessions: game, sessionSharingEnabled: { true })
        let headers = ["Authorization": "Bearer " + grant.token]
        let mint = ContinuityV2Request(method: "POST", path: "/continuity/v2/session/mint", headers: headers, body: Data(#"{"key":"disc"}"#.utf8))
        await game.restart(changeWhileMinting: true)
        let staleMint = await routes.handle(mint)
        XCTAssertEqual(staleMint.status, 409)
        let acceptedMint = await routes.handle(mint)
        XCTAssertEqual(acceptedMint.status, 200)
        let file = ContinuityV2Request(method: "GET", path: "/continuity/v2/file", query: ["key": "disc", "path": "disc.iso"], headers: headers)
        let acceptedFile = await routes.handle(file)
        XCTAssertEqual(acceptedFile.status, 200)
        await game.restart(changeWhileMinting: false)
        let staleFile = await routes.handle(file)
        XCTAssertEqual(staleFile.status, 403)
    }
}
