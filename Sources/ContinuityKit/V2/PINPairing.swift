import CryptoKit
import Foundation
internal import SRP

/// One host-approved, single-attempt PIN pairing. A host displays the PIN on its
/// own screen. Only Challenge, Response and Confirmation cross the network.
public enum ContinuityV2PINPairing {
    public enum Failure: Error { case invalidExchange }

    public struct Challenge: Codable, Sendable {
        enum CodingKeys: String, CodingKey { case id = "pairId", expiresAt, nonce, server, salt, publicValue }
        public let id: String
        public let expiresAt: Date
        public let nonce: Data
        public let server: ContinuityV2AuthPeer
        public let salt: Data
        public let publicValue: Data

        init(id: String, expiresAt: Date, nonce: Data, server: ContinuityV2AuthPeer, salt: Data, publicValue: Data) {
            self.id = id
            self.expiresAt = expiresAt
            self.nonce = nonce
            self.server = server
            self.salt = salt
            self.publicValue = publicValue
        }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let date = try fields.decode(String.self, forKey: .expiresAt)
            guard let expiry = ISO8601DateFormatter().date(from: date) else {
                throw DecodingError.dataCorruptedError(forKey: .expiresAt, in: fields, debugDescription: "Expected ISO 8601 expiry")
            }
            try self.init(id: fields.decode(String.self, forKey: .id), expiresAt: expiry,
                          nonce: fields.decode(Data.self, forKey: .nonce), server: fields.decode(ContinuityV2AuthPeer.self, forKey: .server),
                          salt: fields.decode(Data.self, forKey: .salt), publicValue: fields.decode(Data.self, forKey: .publicValue))
        }

        public func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(id, forKey: .id)
            try fields.encode(ISO8601DateFormatter().string(from: expiresAt), forKey: .expiresAt)
            try fields.encode(nonce, forKey: .nonce)
            try fields.encode(server, forKey: .server)
            try fields.encode(salt, forKey: .salt)
            try fields.encode(publicValue, forKey: .publicValue)
        }
    }

    public struct Response: Codable, Sendable {
        public let publicValue: Data
        public let proof: Data
        public let signature: Data
    }

    public struct Confirmation: Codable, Sendable {
        public let proof: Data
        public let signature: Data
    }

    private static var configuration: SRPConfiguration<SHA256> { SRPConfiguration(.N3072) }

    private static func binding(id: String, nonce: Data, client: ContinuityV2AuthPeer, server: ContinuityV2AuthPeer) throws -> Data {
        guard UUID(uuidString: id)?.uuidString.lowercased() == id else { throw Failure.invalidExchange }
        let transcript = try ContinuityV2AuthTranscript(authID: id, client: client, server: server, nonce: nonce, scopes: [])
        return Data("pvcontinuity-pair-v2|".utf8) + transcript.bytes
    }

    private static func user(_ binding: Data) -> String {
        Data(SHA256.hash(data: binding)).base64EncodedString()
    }

    private static func validSignature(_ signature: Data, message: Data, peer: ContinuityV2AuthPeer) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: peer.publicKey) else { return false }
        return key.isValidSignature(signature, for: message)
    }

    public actor Host {
        nonisolated public let challenge: Challenge
        /// Render locally after the host approves the request. Never serialize or log.
        nonisolated public let displayPIN: String
        private let expires = ContinuousClock.now.advanced(by: .seconds(120))
        private var consumed = false
        private let client: ContinuityV2AuthPeer
        private let signingKey: Curve25519.Signing.PrivateKey
        private let binding: Data
        private let keys: SRPKeyPair
        private let verifier: SRPKey

        public init(client: ContinuityV2AuthPeer, server: ContinuityV2AuthPeer, identity: ContinuityPeerIdentity) throws {
            guard server.publicKey == identity.publicKeyData else { throw Failure.invalidExchange }
            let id = UUID().uuidString.lowercased()
            let nonce = ContinuityPairingMath.makeNonce()
            let binding = try ContinuityV2PINPairing.binding(id: id, nonce: nonce, client: client, server: server)
            let pin = String(format: "%06d", Int.random(in: 0..<1_000_000))
            let srp = SRPClient(configuration: configuration)
            let (salt, verifier) = srp.generateSaltAndVerifier(username: user(binding), password: pin)
            let keys = SRPServer(configuration: configuration).generateKeys(verifier: verifier)
            self.client = client
            self.signingKey = identity.signingKey
            self.binding = binding
            self.verifier = verifier
            self.keys = keys
            self.displayPIN = pin
            self.challenge = Challenge(id: id, expiresAt: Date().addingTimeInterval(120), nonce: nonce, server: server, salt: Data(salt), publicValue: Data(keys.public.bytes))
        }

        /// After success the host may remember the client's public key. A new
        /// attempt requires a new locally approved request and a new random PIN.
        public func confirm(_ response: Response) throws -> Confirmation {
            guard !consumed, ContinuousClock.now < expires else { throw Failure.invalidExchange }
            consumed = true
            guard response.publicValue.count == 384, response.proof.count == 32,
                  validSignature(response.signature, message: binding + response.proof, peer: client) else { throw Failure.invalidExchange }
            let srp = SRPServer(configuration: configuration)
            let publicKey = SRPKey(response.publicValue)
            let secret = try srp.calculateSharedSecret(clientPublicKey: publicKey, serverKeys: keys, verifier: verifier)
            let proof = Data(try srp.verifyClientProof(proof: Array(response.proof), username: user(binding),
                salt: Array(challenge.salt), clientPublicKey: publicKey, serverPublicKey: keys.public, sharedSecret: secret))
            return Confirmation(proof: proof, signature: try signingKey.signature(for: binding + response.proof + proof))
        }
    }

    public struct Client: Sendable {
        public let response: Response
        private let expectedProof: Data
        private let binding: Data
        private let server: ContinuityV2AuthPeer

        public init(pin: String, client: ContinuityV2AuthPeer, identity: ContinuityPeerIdentity, challenge: Challenge) throws {
            guard client.publicKey == identity.publicKeyData, pin.utf8.count == 6,
                  pin.utf8.allSatisfy({ (48...57).contains($0) }),
                  challenge.publicValue.count == 384, challenge.salt.count == 32 else { throw Failure.invalidExchange }
            let binding = try ContinuityV2PINPairing.binding(id: challenge.id, nonce: challenge.nonce, client: client, server: challenge.server)
            let username = user(binding)
            let srp = SRPClient(configuration: configuration)
            let keys = srp.generateKeys()
            let serverKey = SRPKey(challenge.publicValue)
            let secret = try srp.calculateSharedSecret(username: username, password: pin, salt: Array(challenge.salt),
                clientKeys: keys, serverPublicKey: serverKey)
            let proof = srp.calculateClientProof(username: username, salt: Array(challenge.salt),
                clientPublicKey: keys.public, serverPublicKey: serverKey, sharedSecret: secret)
            expectedProof = Data(srp.calculateServerProof(clientPublicKey: keys.public, clientProof: proof, sharedSecret: secret))
            self.binding = binding
            server = challenge.server
            response = Response(publicValue: Data(keys.public.bytes), proof: Data(proof),
                signature: try identity.signingKey.signature(for: binding + Data(proof)))
        }

        /// The client may remember the server's public key only after confirmation.
        public func verify(_ confirmation: Confirmation) throws {
            guard confirmation.proof == expectedProof,
                  validSignature(confirmation.signature, message: binding + response.proof + expectedProof, peer: server)
            else { throw Failure.invalidExchange }
        }
    }
}
