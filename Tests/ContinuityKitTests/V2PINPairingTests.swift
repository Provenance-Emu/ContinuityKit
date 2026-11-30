import ContinuityKit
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
        let pairing = try ContinuityV2PINPairing.Client(pin: host.displayPIN, client: client, identity: phone, challenge: host.challenge)
        let confirmation = try await host.confirm(pairing.response)
        try pairing.verify(confirmation)
        do {
            _ = try await host.confirm(pairing.response)
            XCTFail("A consumed challenge must expire")
        } catch ContinuityV2PINPairing.Failure.invalidExchange {}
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
