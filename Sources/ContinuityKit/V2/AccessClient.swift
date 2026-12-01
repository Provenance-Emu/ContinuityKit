import Foundation

/// Client for one selected peer. Its transport owns a single peer connection and
/// must neither follow redirects nor route a request through a different peer.
public struct ContinuityV2AccessClient: Sendable {
    public protocol Connection: Sendable {
        /// Send over the selected LAN connection. PIN pairing authenticates its
        /// own messages and can use the listener's plaintext pairing routes.
        func sendPairing(_ request: ContinuityV2Request) async throws -> ContinuityResponse
        /// Authenticate the encrypted connection to this exact host public key
        /// before transmitting, including on reconnection.
        func sendAuthenticated(_ request: ContinuityV2Request, peer: ContinuityV2AuthPeer) async throws -> ContinuityResponse
    }

    public enum Failure: Error { case unexpectedPeer, expired, invalidResponse, pairingRequired, httpStatus(Int) }
    private struct PairStart: Encodable { let client: ContinuityV2AuthPeer }
    private struct PairComplete: Encodable { let pairId: String; let response: ContinuityV2PINPairing.Response }
    private struct AuthStart: Encodable { let client: ContinuityV2AuthPeer; let scopes: [String]; let saveFormats: [String] }
    private struct AuthComplete: Encodable { let authId: String; let clientSignature: Data; let sameOwner: Bool }

    private let connection: any Connection
    private let identity: ContinuityPeerIdentity
    private let client: ContinuityV2AuthPeer
    private let remoteID: String
    private let remoteApp: ContinuityV2DiscoveryRecord.App

    public init(connection: any Connection, identity: ContinuityPeerIdentity, app: ContinuityV2DiscoveryRecord.App,
                remote: ContinuityV2DiscoveryRecord) {
        self.connection = connection
        self.identity = identity
        self.remoteID = remote.peerID
        self.remoteApp = remote.app
        client = .init(pid: ContinuityV2AuthPeer.peerID(for: identity.publicKeyData), app: app.rawValue,
                       name: identity.name, publicKey: identity.publicKeyData)
    }

    private func beforeDeadline<T: Sendable>(_ deadline: ContinuousClock.Instant,
                                             _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        guard ContinuousClock.now < deadline else { throw Failure.expired }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await ContinuousClock().sleep(until: deadline)
                throw Failure.expired
            }
            defer { group.cancelAll() }
            guard let value = try await group.next(), ContinuousClock.now < deadline else { throw Failure.expired }
            return value
        }
    }

    /// Call from the user's pair action. The PIN is entered on this device.
    public func pair(enterPIN: @Sendable (String) async throws -> String) async throws -> ContinuityV2AuthPeer {
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        let start = try request("pair/start", PairStart(client: client))
        let challenge: ContinuityV2PINPairing.Challenge = try decode(await beforeDeadline(deadline) { try await connection.sendPairing(start) })
        try validate(challenge.server)
        // Plaintext display names are outside the PIN transcript. Use the selected app and key.
        let peer = ContinuityV2AuthPeer(pid: remoteID, app: remoteApp.rawValue,
                                        name: "\(remoteApp.rawValue) · \(remoteID.prefix(12))", publicKey: challenge.server.publicKey)
        let pin = try await enterPIN(peer.name)
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw Failure.expired }
        let exchange = try ContinuityV2PINPairing.Client(pin: pin, client: client, identity: identity, challenge: challenge)
        let complete = try request("pair/complete", PairComplete(pairId: challenge.id, response: exchange.response))
        let confirmation: ContinuityV2PINPairing.Confirmation = try decode(await beforeDeadline(deadline) { try await connection.sendPairing(complete) })
        try exchange.verify(confirmation)
        return peer
    }

    public func authorize(peer: ContinuityV2AuthPeer, scopes: Set<String>, saveFormats: Set<String> = [],
                          accountProof: ContinuityV2PrivateAccountProof? = nil) async throws -> ContinuityV2HostAuthorization.Token {
        try validate(peer)
        let requested = scopes.sorted(), formats = saveFormats.sorted()
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        let start = try request("auth/start", AuthStart(client: client, scopes: requested, saveFormats: formats))
        let challenge: ContinuityV2HostAuthorization.Challenge = try decode(await beforeDeadline(deadline) { try await connection.sendAuthenticated(start, peer: peer) })
        try validate(challenge.server)
        guard challenge.server.publicKey == peer.publicKey else { throw Failure.unexpectedPeer }
        let transcript = try ContinuityV2AuthTranscript(authID: challenge.authId, client: client, server: challenge.server,
                                                       nonce: challenge.nonce, scopes: requested, saveFormats: formats)
        var publishedSignature: Data?
        if let accountProof {
            do {
                publishedSignature = try await beforeDeadline(deadline) {
                    try await accountProof.publishSignature(challenge: challenge, localIdentity: identity, app: client.app,
                                               scopes: requested, saveFormats: formats)
                }
            } catch { try Task.checkCancellation() }
        }
        try Task.checkCancellation()
        let signature = try publishedSignature ?? identity.signingKey.signature(for: transcript.bytes)
        let complete = try request("auth/complete", AuthComplete(authId: challenge.authId,
                                   clientSignature: signature, sameOwner: publishedSignature != nil))
        var response = try await beforeDeadline(deadline) { try await connection.sendAuthenticated(complete, peer: peer) }
        while response.status == 202 {
            try Task.checkCancellation()
            let retryHeader = response.headers.first { $0.key.caseInsensitiveCompare("Retry-After") == .orderedSame }?.value
            let interval = max(1, retryHeader.flatMap(Int.init) ?? 1)
            guard interval <= 120, ContinuousClock.now.advanced(by: .seconds(interval)) < deadline else { throw Failure.expired }
            try await Task.sleep(for: .seconds(interval))
            response = try await beforeDeadline(deadline) { try await connection.sendAuthenticated(complete, peer: peer) }
        }
        let token: ContinuityV2HostAuthorization.Token = try decode(response)
        guard !token.token.isEmpty, Set(token.scopes).isSubset(of: scopes) else { throw Failure.invalidResponse }
        return token
    }

    private func validate(_ peer: ContinuityV2AuthPeer) throws {
        guard peer.app == remoteApp.rawValue, peer.pid == remoteID, peer.publicKey.count == 32,
              peer.pid == ContinuityV2AuthPeer.peerID(for: peer.publicKey) else { throw Failure.unexpectedPeer }
    }

    private func request(_ route: String, _ body: some Encodable) throws -> ContinuityV2Request {
        .init(method: "POST", path: "/continuity/v2/" + route, headers: ["Content-Type": "application/json"],
              body: try JSONEncoder().encode(body))
    }

    private func decode<T: Decodable>(_ response: ContinuityResponse) throws -> T {
        if response.status == 410 { throw Failure.expired }
        if response.status == 401 { throw Failure.pairingRequired }
        guard response.status == 200 else { throw Failure.httpStatus(response.status) }
        guard response.body.count <= 16 * 1024 else { throw Failure.invalidResponse }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: response.body)
    }
}
