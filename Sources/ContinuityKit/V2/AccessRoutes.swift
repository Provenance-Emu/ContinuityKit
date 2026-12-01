import Foundation

/// Handles the authorization and pairing requests received by a Continuity v2 listener.
/// The app owns sharing settings, local PIN presentation and persistence of approved peers.
public actor ContinuityV2AccessRoutes {
    private struct PairStart: Decodable { let client: ContinuityV2AuthPeer }
    private struct PairComplete: Decodable { let pairId: String; let response: ContinuityV2PINPairing.Response }
    private struct AuthStart: Decodable { let client: ContinuityV2AuthPeer; let scopes: [String]; let saveFormats: [String]? }
    private struct AuthComplete: Decodable { let authId: String; let clientSignature: Data; let sameOwner: Bool? }
    private struct Pairing {
        let id: UUID
        let source: String
        let client: ContinuityV2AuthPeer
        let expires: ContinuousClock.Instant
        var host: ContinuityV2PINPairing.Host?
    }

    private let identity: ContinuityPeerIdentity
    private let server: ContinuityV2AuthPeer
    public nonisolated let authorization: ContinuityV2HostAuthorization
    private let sharingEnabled: @Sendable () -> Bool
    private let policy: @Sendable (ContinuityV2AuthPeer) -> ContinuityV2HostAuthorization.Policy
    private let approvePairing: @Sendable (ContinuityV2AuthPeer) async -> Bool
    private let displayPIN: @Sendable (ContinuityV2AuthPeer, String) async -> Void
    private let savePeer: @Sendable (ContinuityV2AuthPeer) async throws -> Void
    private let accountProof: ContinuityV2PrivateAccountProof?
    private let accountScopes: @Sendable () -> Set<String>
    private var pairing: Pairing?
    private var nextPrompt = ContinuousClock.now

    public init(
        identity: ContinuityPeerIdentity, app: String,
        sharingEnabled: @escaping @Sendable () -> Bool,
        policy: @escaping @Sendable (ContinuityV2AuthPeer) -> ContinuityV2HostAuthorization.Policy,
        approvePairing: @escaping @Sendable (ContinuityV2AuthPeer) async -> Bool,
        displayPIN: @escaping @Sendable (ContinuityV2AuthPeer, String) async -> Void,
        savePeer: @escaping @Sendable (ContinuityV2AuthPeer) async throws -> Void,
        accountProof: ContinuityV2PrivateAccountProof? = nil,
        accountScopes: @escaping @Sendable () -> Set<String> = { [] }
    ) {
        self.identity = identity
        let key = identity.publicKeyData
        let server = ContinuityV2AuthPeer(pid: ContinuityV2AuthPeer.peerID(for: key), app: app, name: identity.name, publicKey: key)
        self.server = server
        self.authorization = ContinuityV2HostAuthorization(server: server, policy: policy)
        self.sharingEnabled = sharingEnabled
        self.policy = policy
        self.approvePairing = approvePairing
        self.displayPIN = displayPIN
        self.savePeer = savePeer
        self.accountProof = accountProof
        self.accountScopes = accountScopes
    }

    /// Call when disabling the listener or when the Apple account changes.
    public func reset() async {
        pairing = nil
        await authorization.revokeAll()
    }

    /// Dispatch only from the LAN listener, which requires TLS for the auth routes.
    public func handle(_ request: ContinuityV2Request) async -> ContinuityV2Response {
        guard sharingEnabled() else { return .error(404, "sharing disabled") }
        guard request.method == "POST", let source = request.remoteAddress, let data = request.body,
              data.count <= 16 * 1024 else { return .error(400, "invalid request") }
        let decoder = JSONDecoder()
        do {
            switch request.path {
            case "/continuity/v2/pair/start":
                let client = try decoder.decode(PairStart.self, from: data).client
                guard client.publicKey.count == 32, client.pid == ContinuityV2AuthPeer.peerID(for: client.publicKey),
                      ["provenance", "ifly", "icube"].contains(client.app), client.name.utf8.count <= 128 else { return .error(400, "invalid peer") }
                guard isAllowed(client) else { return .error(403, "pairing denied") }
                let now = ContinuousClock.now
                guard now >= nextPrompt, pairing.map({ $0.expires <= now }) ?? true else { return .error(429, "pairing busy") }
                let id = UUID()
                nextPrompt = now.advanced(by: .seconds(15))
                pairing = Pairing(id: id, source: source, client: client, expires: now.advanced(by: .seconds(120)))
                let approved = await approvePairing(client)
                guard let current = pairing, current.id == id else { return .error(410, "pairing expired") }
                guard approved, isAllowed(client), current.expires > .now else {
                    pairing = nil
                    return .error(403, "pairing denied")
                }
                let host = try ContinuityV2PINPairing.Host(client: client, server: server, identity: identity)
                pairing?.host = host
                await displayPIN(client, host.displayPIN)
                guard pairing?.id == id, isAllowed(client) else { return .error(410, "pairing expired") }
                return try encode(host.challenge)
            case "/continuity/v2/pair/complete":
                let body = try decoder.decode(PairComplete.self, from: data)
                guard let active = pairing, let host = active.host, active.expires > .now,
                      active.source == source, host.challenge.id == body.pairId else { return .error(410, "pairing expired") }
                guard isAllowed(active.client) else { return .error(403, "pairing denied") }
                pairing?.host = nil
                defer { if pairing?.id == active.id { pairing = nil } }
                let confirmation = try await host.confirm(body.response)
                guard pairing?.id == active.id, isAllowed(active.client) else { return .error(403, "pairing denied") }
                pairing = nil
                try await savePeer(active.client)
                return try encode(confirmation)
            case "/continuity/v2/auth/start":
                let body = try decoder.decode(AuthStart.self, from: data)
                guard isAllowed(body.client) else { return .error(403, "authorization denied") }
                return try encode(await authorization.start(source: source, client: body.client, scopes: body.scopes, saveFormats: body.saveFormats ?? []))
            case "/continuity/v2/auth/complete":
                let body = try decoder.decode(AuthComplete.self, from: data)
                let result = try await authorization.complete(authId: body.authId, signature: body.clientSignature)
                if case .authorized(let token) = result { return try encode(token) }
                if body.sameOwner == true, let accountProof,
                   await authorization.resolveSameAccount(authId: body.authId, proof: accountProof, allowing: accountScopes()),
                   sharingEnabled(),
                   case .authorized(let token) = try await authorization.complete(authId: body.authId, signature: body.clientSignature) {
                    return try encode(token)
                }
                return .error(401, "pairing required")
            default: return .error(404, "unknown route")
            }
        } catch ContinuityV2HostAuthorization.Failure.capacityReached {
            return .error(429, "too many pending exchanges")
        } catch ContinuityV2HostAuthorization.Failure.challengeExpired {
            return .error(410, "challenge expired")
        } catch is DecodingError {
            return .error(400, "invalid request")
        } catch {
            return .error(403, "authorization denied")
        }
    }

    private func isAllowed(_ client: ContinuityV2AuthPeer) -> Bool {
        if case .deny = policy(client) { return false }
        return sharingEnabled()
    }

    private func encode<T: Encodable>(_ value: T) throws -> ContinuityV2Response {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return .json(try encoder.encode(value), headers: ["Cache-Control": "private, no-store"])
    }
}
