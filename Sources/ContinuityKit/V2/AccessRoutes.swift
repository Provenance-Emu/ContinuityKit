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
        var expires: ContinuousClock.Instant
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
    private let approveAccess: (@Sendable (ContinuityV2HostAuthorization.Approval) async -> Set<String>)?
    private var approvalTasks: [String: Task<Void, Never>] = [:]
    private var approvalTail: String?
    private var presentingPair: UUID?
    private var savingPeer: Task<Void, Error>?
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
        accountScopes: @escaping @Sendable () -> Set<String> = { [] },
        approveAccess: (@Sendable (ContinuityV2HostAuthorization.Approval) async -> Set<String>)? = nil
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
        self.approveAccess = approveAccess
    }

    /// Call when disabling the listener or when the Apple account changes.
    public func reset() async {
        pairing = nil
        presentingPair = nil
        approvalTasks.values.forEach { $0.cancel() }
        approvalTasks.removeAll()
        approvalTail = nil
        let save = savingPeer
        save?.cancel()
        await authorization.revokeAll()
        _ = await save?.result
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
                guard presentingPair == nil, savingPeer == nil, now >= nextPrompt, pairing.map({ $0.expires <= now }) ?? true else { return .error(429, "pairing busy") }
                let id = UUID()
                nextPrompt = now.advanced(by: .seconds(15))
                pairing = Pairing(id: id, source: source, client: client, expires: now.advanced(by: .seconds(120)))
                presentingPair = id
                defer { if presentingPair == id { presentingPair = nil } }
                let approved = await approvePairing(client)
                guard let current = pairing, current.id == id else { return .error(410, "pairing expired") }
                guard approved, isAllowed(client), current.expires > .now else {
                    pairing = nil
                    return .error(403, "pairing denied")
                }
                let host = try ContinuityV2PINPairing.Host(client: client, server: server, identity: identity)
                pairing?.expires = .now.advanced(by: .seconds(120))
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
                let save = Task { [savePeer] in
                    try Task.checkCancellation()
                    try await savePeer(active.client)
                }
                savingPeer = save
                defer { savingPeer = nil }
                try await save.value
                guard pairing?.id == active.id, isAllowed(active.client), !save.isCancelled else { return .error(410, "pairing expired") }
                return try encode(confirmation)
            case "/continuity/v2/auth/start":
                let body = try decoder.decode(AuthStart.self, from: data)
                guard isAllowed(body.client) else { return .error(403, "authorization denied") }
                return try encode(await authorization.start(source: source, client: body.client, scopes: body.scopes, saveFormats: body.saveFormats ?? []))
            case "/continuity/v2/auth/complete":
                let body = try decoder.decode(AuthComplete.self, from: data)
                let checkAccount = body.sameOwner == true && accountProof != nil
                let result = try await authorization.complete(authId: body.authId, signature: body.clientSignature, checkAccount: checkAccount)
                if case .authorized(let token) = result { return try encode(token) }
                if case .needsApproval(let approval) = result {
                    var resolved = false
                    if checkAccount, let accountProof {
                        resolved = await authorization.resolveSameAccount(authId: body.authId, proof: accountProof, allowing: accountScopes)
                        // Account verification can be unavailable even for a trusted device.
                        if !resolved, sharingEnabled(), let token = try await authorization.issueForTrustedPeer(authId: body.authId, signature: body.clientSignature) {
                            return try encode(token)
                        }
                    }
                    if resolved, sharingEnabled(),
                       case .authorized(let token) = try await authorization.complete(authId: body.authId, signature: body.clientSignature) {
                        return try encode(token)
                    }
                    if let approveAccess {
                        guard approvalTasks.count < 16 else { return .error(429, "approval queue full") }
                        let previous = approvalTail.flatMap { approvalTasks[$0] }
                        approvalTail = body.authId
                        approvalTasks[body.authId] = Task { [weak self, authorization] in
                            await previous?.value
                            if !Task.isCancelled, await authorization.isAwaitingApproval(body.authId), await self?.isAllowed(approval.client) == true {
                                let scopes = await approveAccess(approval)
                                if !Task.isCancelled { _ = await authorization.resolveApproval(authId: body.authId, allowing: scopes) }
                            } else if !Task.isCancelled {
                                // Policy changed while queued. Finish this exchange even if it changes back.
                                _ = await authorization.resolveApproval(authId: body.authId, allowing: [])
                            }
                            await self?.finishedApproval(body.authId)
                        }
                    }
                }
                // A poll can observe .pending just before the approval finishes and
                // removes its task while this actor is suspended in complete().
                // Let the next poll collect that decision instead of demanding a PIN.
                if approveAccess != nil {
                    return .json(Data(#"{"status":"pending"}"#.utf8), status: 202, headers: ["Retry-After": "1"])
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

    private func finishedApproval(_ id: String) {
        approvalTasks[id] = nil
        if approvalTail == id { approvalTail = nil }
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
