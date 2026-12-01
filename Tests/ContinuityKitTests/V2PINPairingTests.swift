@testable import ContinuityKit
import XCTest

final class V2PINPairingTests: XCTestCase {
    private func peer(_ identity: ContinuityPeerIdentity, app: String) -> ContinuityV2AuthPeer {
        let key = identity.publicKeyData
        return .init(pid: ContinuityV2AuthPeer.peerID(for: key), app: app, name: identity.name, publicKey: key)
    }

    func testMutualConfirmationAndSingleUse() async throws {
        let phone = ContinuityPeerIdentity(name: "Phone"), tv = ContinuityPeerIdentity(name: "TV")
        let client = peer(phone, app: "ifly"), server = peer(tv, app: "icube")
        let host = try ContinuityV2PINPairing.Host(client: client, server: server, identity: tv)
        let bytes = try JSONEncoder().encode(host.challenge)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(wire["pairId"] as? String, host.challenge.id)
        XCTAssertNotNil((wire["expiresAt"] as? String).flatMap(ISO8601DateFormatter().date(from:)))
        let echoed = try JSONDecoder().decode(ContinuityV2PINPairing.Challenge.self, from: bytes)
        XCTAssertEqual(echoed.nonce, host.challenge.nonce)
        let pairing = try ContinuityV2PINPairing.Client(pin: host.displayPIN, client: client, identity: phone, challenge: host.challenge)
        let confirmation = try await host.confirm(pairing.response)
        try pairing.verify(confirmation)
        do {
            _ = try await host.confirm(pairing.response)
            XCTFail("A consumed challenge must expire")
        } catch ContinuityV2PINPairing.Failure.invalidExchange {}
    }

    func testConfirmationRequiresBothProofsFromThisExchange() async throws {
        let phone = ContinuityPeerIdentity(name: "Phone"), tv = ContinuityPeerIdentity(name: "TV")
        let client = peer(phone, app: "ifly"), server = peer(tv, app: "icube")
        func exchange() async throws -> (ContinuityV2PINPairing.Client, ContinuityV2PINPairing.Confirmation) {
            let host = try ContinuityV2PINPairing.Host(client: client, server: server, identity: tv)
            let pairing = try ContinuityV2PINPairing.Client(pin: host.displayPIN, client: client,
                                                            identity: phone, challenge: host.challenge)
            return (pairing, try await host.confirm(pairing.response))
        }
        let (pairing, confirmation) = try await exchange()
        var alteredProof = confirmation.proof
        alteredProof[0] ^= 1
        var alteredSignature = confirmation.signature
        alteredSignature[0] ^= 1
        XCTAssertThrowsError(try pairing.verify(.init(proof: alteredProof, signature: confirmation.signature)))
        XCTAssertThrowsError(try pairing.verify(.init(proof: confirmation.proof, signature: alteredSignature)))
        let (_, otherConfirmation) = try await exchange()
        XCTAssertThrowsError(try pairing.verify(otherConfirmation))
        try pairing.verify(confirmation)
    }

    func testIncorrectCodeConsumesTheAttempt() async throws {
        let phone = ContinuityPeerIdentity(name: "Phone"), tv = ContinuityPeerIdentity(name: "TV")
        let client = peer(phone, app: "ifly")
        let host = try ContinuityV2PINPairing.Host(client: client, server: peer(tv, app: "icube"), identity: tv)
        let wrong = host.displayPIN == "000000" ? "000001" : "000000"
        let pairing = try ContinuityV2PINPairing.Client(pin: wrong, client: client, identity: phone, challenge: host.challenge)
        do {
            _ = try await host.confirm(pairing.response)
            XCTFail("An incorrect PIN must fail")
        } catch {}
        let correct = try ContinuityV2PINPairing.Client(pin: host.displayPIN, client: client, identity: phone, challenge: host.challenge)
        do {
            _ = try await host.confirm(correct.response)
            XCTFail("A failed attempt must require a fresh PIN")
        } catch ContinuityV2PINPairing.Failure.invalidExchange {}
    }
}
